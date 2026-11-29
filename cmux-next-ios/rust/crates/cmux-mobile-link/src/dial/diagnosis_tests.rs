use super::*;

#[test]
fn a_dial_that_never_reached_the_peer_says_why_each_path_failed() {
    let diagnosis = Diagnosis::default();
    diagnosis.udp("blocked");
    diagnosis.turn("no_allocation", Some("turn.cloudflare.com".into()));
    // Before the relay was tried it is still a plain timeout.
    assert!(matches!(diagnosis.timed_out(TransportKind::WireGuard), DialError::Timeout));
    diagnosis.relay_failed(
        &RelayFailure::TlsRejected { detail: "invalid peer certificate: UnknownIssuer".into() },
        "mobile-api.cmux.dev".into(),
    );
    let DialError::Blocked(failures) = diagnosis.timed_out(TransportKind::WireGuard) else {
        panic!("not blocked")
    };
    assert_eq!(failures.relay.as_deref(), Some("tls_rejected"));
    assert_eq!(
        failures.to_string(),
        "UDP blocked; TURN (turn.cloudflare.com) no allocation; cmux relay (mobile-api.cmux.dev) tls rejected: invalid peer certificate: UnknownIssuer"
    );
    let json: serde_json::Value = serde_json::from_str(&failures.to_json()).unwrap();
    assert_eq!(json["udp"], "blocked");
    assert_eq!(json["turnHost"], "turn.cloudflare.com");
    assert_eq!(json["relay"], "tls_rejected");
    assert!(json.get("relayStatus").is_none());
    // WebRTC never says blocked; a dial that reached the peer once never does.
    assert!(matches!(diagnosis.timed_out(TransportKind::WebRtc), DialError::Timeout));
    diagnosis.reached();
    assert!(matches!(diagnosis.timed_out(TransportKind::WireGuard), DialError::Timeout));
}

#[test]
fn a_turned_off_relay_and_a_proxy_refusal_read_differently() {
    let diagnosis = Diagnosis::default();
    diagnosis.relay_failed(&RelayFailure::Refused { status: 503, code: "relay_off".into() }, "h".into());
    assert_eq!(diagnosis.snapshot().relay.as_deref(), Some("off"));
    diagnosis.relay_failed(&RelayFailure::Refused { status: 403, code: String::new() }, "h".into());
    let failures = diagnosis.snapshot();
    assert_eq!((failures.relay.as_deref(), failures.relay_status), (Some("refused"), Some(403)));
    assert_eq!(failures.relay_detail, None);
}

#[tokio::test]
async fn giving_up_wakes_the_dial_once_and_never_after_the_peer_was_reached() {
    let diagnosis = Diagnosis::default();
    let waiting = tokio::spawn({
        let diagnosis = diagnosis.clone();
        async move { diagnosis.given_up().await }
    });
    diagnosis.give_up();
    tokio::time::timeout(std::time::Duration::from_secs(1), waiting).await.unwrap().unwrap();
    let reached = Diagnosis::default();
    reached.reached();
    reached.give_up();
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(50), reached.given_up()).await.is_err(),
        "a dial that reached its peer is not blocked"
    );
}
