use super::*;

#[tokio::test]
async fn a_record_round_trips_and_an_oversized_one_closes_the_reader() {
    let (mut a, mut b) = tokio::io::duplex(1 << 16);
    write_frame(&mut a, &json!({"id": 1, "method": "read"})).await.unwrap();
    assert_eq!(read_frame(&mut b).await, Some(json!({"id": 1, "method": "read"})));
    a.write_u32((MAX_FRAME + 1) as u32).await.unwrap();
    assert_eq!(read_frame(&mut b).await, None);
}

const CAPACITY: &str = "link transport failed: relay allocation is temporarily unavailable \
                        (relay code slot-circuit-capacity)";

/// The 12:52Z round-trip probe's failure: the relay's first capacity refusal failed the move.
/// Now the dial waits and asks again, and a refusal that clears is a dial that works.
#[tokio::test(start_paused = true)]
async fn a_capacity_refusal_is_dialed_again_until_the_relay_has_room() {
    let tries = std::cell::Cell::new(0);
    let started = tokio::time::Instant::now();
    let got = dial_past_capacity(
        || {
            tries.set(tries.get() + 1);
            let n = tries.get();
            async move { if n < 4 { Err(CAPACITY.to_owned()) } else { Ok(n) } }
        },
        || async { None::<Result<u32, String>> },
        &CAPACITY_WAITS,
    )
    .await;
    assert_eq!(got, Ok(4));
    assert_eq!(started.elapsed(), Duration::from_millis(250 + 500 + 1000));
}

#[tokio::test(start_paused = true)]
async fn a_capacity_refusal_rides_an_open_kept_circuit_with_no_wait() {
    let started = tokio::time::Instant::now();
    let got = dial_past_capacity(
        || async { Err::<&str, _>(CAPACITY.to_owned()) },
        || async { Some(Ok("kept")) },
        &CAPACITY_WAITS,
    )
    .await;
    assert_eq!(got, Ok("kept"));
    assert_eq!(started.elapsed(), Duration::ZERO);
}

#[tokio::test(start_paused = true)]
async fn any_other_dial_error_answers_at_once_and_a_lasting_refusal_says_how_long() {
    let tries = std::cell::Cell::new(0);
    let other = dial_past_capacity(
        || {
            tries.set(tries.get() + 1);
            async { Err::<(), _>("service.off: no transfer service".to_owned()) }
        },
        || async { None },
        &CAPACITY_WAITS,
    )
    .await;
    assert_eq!(other, Err("service.off: no transfer service".to_owned()));
    assert_eq!(tries.get(), 1);

    let lasting = dial_past_capacity(
        || async { Err::<(), _>(CAPACITY.to_owned()) },
        || async { Some(Err("the machine keeps no circuits".to_owned())) },
        &CAPACITY_WAITS,
    )
    .await
    .unwrap_err();
    assert!(lasting.contains("slot-circuit-capacity"), "{lasting}");
    assert!(lasting.ends_with("refused again after 15750 ms of retries"), "{lasting}");
}

#[test]
fn every_relay_refusal_marked_retryable_counts_as_capacity_but_an_expired_ticket() {
    assert!(capacity_refusal(CAPACITY));
    // The production relay worker's other retryable codes (cmux-platform workers/cmux-remote-relay):
    // the 2026-11-30 13:14Z session-move-gcp failure was one of these, failed at the first refusal.
    for code in ["slot-busy", "standby-capacity", "daemon-offline", "internal-error", "other"] {
        let error = format!("relay allocation is temporarily unavailable (relay code {code})");
        assert!(capacity_refusal(&error), "{error}");
    }
    // The self-hosted relay's limits (cmux-relay `RelayError::capacity`).
    assert!(capacity_refusal(
        "link transport failed: relay allocation is temporarily unavailable (relay code \
         slot-allocation-rate-limit): relay allocation rate limit for this slot was reached"
    ));
    assert!(!capacity_refusal(
        "relay allocation is temporarily unavailable: credential-unavailable: the machine's relay \
         ticket expired and was not renewed (relay code credential-unavailable)"
    ));
    assert!(!capacity_refusal("credential-unavailable: the machine's relay ticket expired"));
    assert!(!capacity_refusal("service.off: no transfer service"));
    // The self-hosted relay's codes (2026-11-30 13:14Z session-move-gcp run).
    assert!(capacity_refusal(
        "link transport failed: relay allocation is temporarily unavailable \
         (relay code slot-allocation-rate-limit): relay allocation rate limit for this slot was reached"
    ));
    assert!(!capacity_refusal(
        "relay allocation is temporarily unavailable (relay code slot-offline)"
    ));
}

/// Every code either relay sends as a capacity refusal counts as one here: the self-hosted relay's
/// `RelayError::capacity("CODE", ...)` and the Cloudflare relay's `capacity(socket, "CODE", ...)`.
#[test]
fn every_relay_capacity_code_counts() {
    let sources = [
        include_str!("../../cmux-relay/src/relay.rs"),
        include_str!("../../cmux-relay/src/relay_inline.rs"),
        include_str!("../../../relays/cloudflare-do/src/slot.rs"),
    ];
    let mut found = Vec::new();
    for source in sources {
        for marker in ["RelayError::capacity(", "capacity(socket,"] {
            for (at, _) in source.match_indices(marker) {
                // A literal code only: the Cloudflare relay's named ones (`standby-capacity` refuses a
                // daemon's standby socket, `daemon-offline` a machine that is gone) are not a dial's
                // passing capacity.
                let Some(code) = source[at + marker.len()..].trim_start().strip_prefix('"') else {
                    continue;
                };
                let code = &code[..code.find('"').unwrap()];
                if code.starts_with("slot-") {
                    found.push(code.to_string());
                }
            }
        }
    }
    assert!(found.len() >= 5, "the relay sources moved; found {found:?}");
    for code in found {
        assert!(
            capacity_refusal(&format!(
                "relay allocation is temporarily unavailable (relay code {code})"
            )),
            "relay capacity code {code} is not waited out (hub_carrier_capacity.rs capacity_refusal)"
        );
    }
}
