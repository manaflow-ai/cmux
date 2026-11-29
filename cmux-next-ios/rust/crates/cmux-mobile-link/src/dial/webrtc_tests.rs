use super::*;

/// A socket lost mid-handshake keeps the dial waiting for the data
/// channel; a backend refusal still ends it.
#[test]
fn a_signaling_outage_does_not_fail_the_handshake() {
    let timeline = Timeline::new();
    assert!(matches!(signaling_outage(Ok(SessionEvent::Disconnected), &timeline, true), Ok(None)));
    assert!(matches!(signaling_outage(Err(DialError::Signaling("reset".into())), &timeline, true), Ok(None)));
    assert!(timeline.get("signaling_lost").is_some());
    // Before the answer arrived there is nothing to finish: fail fast.
    assert!(matches!(
        signaling_outage(Ok(SessionEvent::Disconnected), &timeline, false),
        Err(DialError::Signaling(_))
    ));
    let refused = Err(DialError::Refused { code: "offline".into(), message: String::new() });
    assert!(signaling_outage(refused, &timeline, true).is_err());
}
