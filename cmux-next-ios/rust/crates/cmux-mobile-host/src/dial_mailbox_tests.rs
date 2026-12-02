use super::*;

fn args(phone_key: Value, mac_keys: Value, count: usize) -> Args {
    Args {
        base_url: "http://127.0.0.1:1".into(),
        token: "t".into(),
        mac: "mac-1".into(),
        phone: "phone-1".into(),
        phone_key,
        mac_keys,
        session: "s-1".into(),
        text: "hi".into(),
        count,
        wait: Duration::from_secs(1),
        summary: false,
    }
}

/// The items the stand-in seals open, verify and parse on the Mac as the phone's do.
#[test]
fn the_stand_ins_items_pass_the_macs_checks() {
    let phone_key = new_phone_key().unwrap();
    let secret = crate::seal::random_secret().unwrap();
    let (private, public) =
        (crate::seal::hex(&secret.to_bytes()), crate::seal::point_hex(&secret.public_key()));
    let identity = MacIdentity::from_raw(&private, &public).unwrap();
    let pinned = mac_keys("mac-1", &private, &public).unwrap();
    let sealed = items(&args(phone_key.clone(), pinned, 3), super::unix_ms() / 1000).unwrap();
    assert_eq!(sealed.len(), 3);
    let trust = crate::pairing::DeviceTrust {
        devices: vec![crate::pairing::TrustedDevice {
            id: "phone-1".into(),
            identity_key: phone_key["publicKey"].as_str().unwrap().into(),
            ..Default::default()
        }],
        denied: vec![],
    };
    for item in &sealed {
        let on_hub = cmux_mobile_link::signaling::MailboxItem {
            id: item.id.clone(),
            from: item.phone.clone(),
            sealed: item.sealed.clone(),
            at: None,
            seq: None,
        };
        crate::mailbox::verify(&on_hub, "mac-1", &identity, &trust, super::unix_ms() / 1000)
            .expect("the Mac takes the stand-in's item");
    }
}

/// A box key the pinned identity did not sign is refused before anything is sealed.
#[test]
fn a_box_key_the_pinned_key_did_not_sign_is_refused() {
    let secret = crate::seal::random_secret().unwrap();
    let (private, public) =
        (crate::seal::hex(&secret.to_bytes()), crate::seal::point_hex(&secret.public_key()));
    let mut pinned = mac_keys("mac-1", &private, &public).unwrap();
    pinned["macKey"] = new_phone_key().unwrap()["publicKey"].clone();
    assert!(items(&args(new_phone_key().unwrap(), pinned, 1), super::unix_ms() / 1000).is_err());
}

/// A Mac key pair, and what a phone pins for it.
fn mac() -> (MacIdentity, Value) {
    let secret = crate::seal::random_secret().unwrap();
    let (private, public) =
        (crate::seal::hex(&secret.to_bytes()), crate::seal::point_hex(&secret.public_key()));
    (MacIdentity::from_raw(&private, &public).unwrap(), mac_keys("mac-1", &private, &public).unwrap())
}

fn ack(identity: &MacIdentity, id: &str) -> String {
    identity.sign(&crate::mailbox::ack_message("mac-1", id, true, None)).unwrap()
}

/// The dial pins the Mac's identity key, so the Mac's signed ack reads as
/// applied and an unsigned or stranger-signed one as not confirmed.
#[test]
fn an_applied_outcome_counts_only_with_the_pinned_macs_signature() {
    let (identity, pinned) = mac();
    let (stranger, _) = mac();
    let now = super::unix_ms();
    let mut sent = trackers(&args(new_phone_key().unwrap(), pinned, 3), now).unwrap();
    let bodies: Vec<String> = sent
        .iter()
        .enumerate()
        .map(|(n, s)| {
            let id = s.tracker.id().to_owned();
            match n {
                0 => json!({"state": "applied", "seq": 1, "sig": ack(&identity, &id)}),
                1 => json!({"state": "applied", "seq": 2}),
                _ => json!({"state": "applied", "seq": 3, "sig": ack(&stranger, &id)}),
            }
            .to_string()
        })
        .collect();
    let states: Vec<State> = sent
        .iter_mut()
        .zip(bodies)
        .map(|(s, body)| {
            assert!(matches!(s.tracker.next(now), Step::Send(Request::Post { .. })));
            s.tracker.on_post(200, r#"{"queued":true,"seq":1}"#, now);
            assert!(matches!(s.tracker.next(now + 1_000), Step::Send(Request::Poll { .. })));
            s.tracker.on_poll(200, &body, now + 1_000);
            s.tracker.state().clone()
        })
        .collect();
    assert_eq!(states, vec![State::Applied, State::NotConfirmed, State::NotConfirmed]);
}

#[test]
fn percentiles_are_nearest_rank() {
    assert_eq!(percentile(&[], 50), None);
    assert_eq!(percentile(&[7], 95), Some(7));
    let ten: Vec<u64> = (1..=10).collect();
    assert_eq!(
        (percentile(&ten, 50), percentile(&ten, 95), percentile(&ten, 100)),
        (Some(5), Some(10), Some(10))
    );
    let twenty: Vec<u64> = (1..=20).collect();
    assert_eq!(percentile(&twenty, 95), Some(19));
}

#[test]
fn the_summary_counts_applied_items_and_checks_seq_order() {
    let row = |seq: u64, state: &str, ms: u64| json!({"seq": seq, "state": state, "enqueue_to_final_ms": ms});
    let rows =
        [row(1, "applied", 300), row(2, "applied", 100), row(3, "applied", 200), row(4, "expired", 9_000)];
    let s = summary(&rows);
    assert_eq!(
        (s["items"].as_u64(), s["applied"].as_u64(), s["not_applied"].as_u64()),
        (Some(4), Some(3), Some(1))
    );
    assert_eq!(s["enqueue_to_applied_ms"], json!({"p50": 200, "p95": 300, "max": 300}));
    assert_eq!((s["seqs_in_order"].as_bool(), s["repeated_seqs"].as_u64()), (Some(true), Some(0)));
    let s = summary(&[row(2, "applied", 1), row(1, "applied", 1), row(1, "applied", 1)]);
    assert_eq!((s["seqs_in_order"].as_bool(), s["repeated_seqs"].as_u64()), (Some(false), Some(1)));
}

/// A hub on loopback that holds every item while the Mac is asleep, then
/// has the Mac apply them in seq order with signed acks, as the drain does.
async fn sleeping_hub(
    identity: MacIdentity,
    asleep: Duration,
) -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let posted = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let held = posted.clone();
    let wakes = Instant::now() + asleep;
    let identity = std::sync::Arc::new(identity);
    tokio::spawn(async move {
        loop {
            let Ok((mut conn, _)) = listener.accept().await else { return };
            let (held, identity) = (held.clone(), identity.clone());
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 4096];
                let (head, body) = loop {
                    let Ok(n) = conn.read(&mut chunk).await else { return };
                    if n == 0 {
                        return;
                    }
                    buf.extend_from_slice(&chunk[..n]);
                    let text = String::from_utf8_lossy(&buf).to_string();
                    let Some(end) = text.find("\r\n\r\n") else { continue };
                    let length = text[..end]
                        .lines()
                        .find_map(|l| {
                            l.to_lowercase().strip_prefix("content-length:").map(|v| v.trim().to_owned())
                        })
                        .and_then(|v| v.parse::<usize>().ok())
                        .unwrap_or(0);
                    if buf.len() >= end + 4 + length {
                        break (text[..end].to_owned(), text[end + 4..end + 4 + length].to_owned());
                    }
                };
                let line = head.lines().next().unwrap_or_default().to_owned();
                let answer = if line.starts_with("POST /v1/devices/mac-1/mailbox ") {
                    let id = serde_json::from_str::<Value>(&body).unwrap()["id"].as_str().unwrap().to_owned();
                    let mut held = held.lock().unwrap();
                    let seq = match held.iter().position(|h| *h == id) {
                        Some(at) => at + 1,
                        None => {
                            held.push(id);
                            held.len()
                        }
                    };
                    json!({"queued": true, "delivered": false, "seq": seq})
                } else if let Some(id) = line.strip_prefix("GET /v1/devices/mac-1/mailbox/") {
                    let id = id.split(' ').next().unwrap_or_default();
                    let seq = held.lock().unwrap().iter().position(|h| h == id).map(|at| at + 1);
                    if Instant::now() < wakes {
                        json!({"state": "queued", "seq": seq})
                    } else {
                        let sig =
                            identity.sign(&crate::mailbox::ack_message("mac-1", id, true, None)).unwrap();
                        json!({"state": "applied", "seq": seq, "sig": sig})
                    }
                } else {
                    json!({"error": "not_found"})
                }
                .to_string();
                let reply = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}",
                    answer.len()
                );
                let _ = conn.write_all(reply.as_bytes()).await;
                let _ = conn.shutdown().await;
            });
        }
    });
    (url, posted)
}

/// N sends posted while the Mac sleeps are held, each once and in send
/// order, and end applied (signed) after the wake; each item's enqueue to
/// applied covers the sleep, and the summary reports its p50 and p95.
#[tokio::test]
async fn sends_posted_while_the_mac_sleeps_end_applied_in_order_after_the_wake() {
    let (identity, pinned) = mac();
    let asleep = Duration::from_millis(1_500);
    let (url, posted) = sleeping_hub(identity, asleep).await;
    let mut a = args(new_phone_key().unwrap(), pinned, 4);
    a.base_url = url;
    a.wait = Duration::from_secs(30);
    let rows = tokio::time::timeout(Duration::from_secs(60), run(&a)).await.expect("run ends").unwrap();
    assert_eq!(posted.lock().unwrap().len(), 4, "each item held once");
    let ids: Vec<&str> = rows.iter().map(|r| r["id"].as_str().unwrap()).collect();
    assert_eq!(
        ids,
        posted.lock().unwrap().iter().map(String::as_str).collect::<Vec<_>>(),
        "held in send order"
    );
    for (n, row) in rows.iter().enumerate() {
        assert_eq!(row["state"], "applied", "{row}");
        assert_eq!(row["seq"].as_u64(), Some(n as u64 + 1));
        let (q, f) = (row["enqueued_unix_ms"].as_u64().unwrap(), row["final_unix_ms"].as_u64().unwrap());
        assert_eq!(row["enqueue_to_final_ms"].as_u64(), Some(f - q));
    }
    let s = summary(&rows);
    assert_eq!(
        (s["applied"].as_u64(), s["seqs_in_order"].as_bool(), s["repeated_seqs"].as_u64()),
        (Some(4), Some(true), Some(0))
    );
    let p50 = s["enqueue_to_applied_ms"]["p50"].as_u64().unwrap();
    let p95 = s["enqueue_to_applied_ms"]["p95"].as_u64().unwrap();
    assert!(p50 >= 1_000 && p95 >= p50, "{s}");
}
