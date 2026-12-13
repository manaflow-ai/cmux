use super::*;

const HOUR: u64 = 60 * 60 * 1000;
const A: [u8; 32] = [0xa1; 32];
const B: [u8; 32] = [0xb2; 32];
const C: [u8; 32] = [0xc3; 32];

#[test]
fn a_ring_with_no_rotation_accepts_exactly_its_key() {
    let ring = KeyRing::new(A, 0);
    assert_eq!(ring.standing(&A, u64::MAX), Standing::Current);
    assert!(!ring.accepts(&B, 0));
    assert!(
        !ring
            .rotation_due(RotationPolicy::SUGGESTED, RotationPolicy::SUGGESTED.rotate_after_ms - 1)
    );
    assert!(
        ring.rotation_due(RotationPolicy::SUGGESTED, RotationPolicy::SUGGESTED.rotate_after_ms)
    );
}

#[test]
fn the_old_key_is_accepted_through_its_grace_and_rejected_after() {
    let mut ring = KeyRing::new(A, 0);
    let epoch = ring.rotate(B, HOUR, 1_000).unwrap();
    assert_eq!((epoch.epoch, epoch.public), (1, B));
    assert_eq!(ring.standing(&B, 1_000), Standing::Current);
    assert_eq!(ring.standing(&A, 1_000), Standing::Retiring { until_unix_ms: 1_000 + HOUR });
    // A live link on the old key keeps running through the grace: no gap at rotation.
    assert!(!ring.must_rekey(&A, 1_000 + HOUR - 1));
    assert!(ring.must_rekey(&A, 1_000 + HOUR));
    assert_eq!(ring.standing(&A, 1_000 + HOUR), Standing::Rejected);
    assert!(ring.retiring(1_000 + HOUR).is_none());
}

#[test]
fn a_second_rotation_drops_the_first_old_key_at_once() {
    let mut ring = KeyRing::new(A, 0);
    ring.rotate(B, HOUR, 0).unwrap();
    ring.rotate(C, HOUR, 10).unwrap();
    assert!(!ring.accepts(&A, 10), "only one old key is ever accepted");
    assert_eq!(ring.standing(&B, 10), Standing::Retiring { until_unix_ms: 10 + HOUR });
    assert_eq!(ring.current().epoch, 2);
}

#[test]
fn a_revoke_ends_the_grace_now_and_the_key_never_comes_back() {
    let mut ring = KeyRing::new(A, 0);
    ring.rotate(B, HOUR, 0).unwrap();
    assert_eq!(ring.revoke_retiring().map(|old| old.public), Some(A));
    assert!(ring.must_rekey(&A, 1), "every live link on the revoked key re-handshakes now");
    assert_eq!(ring.rotate(A, HOUR, 2), Err(RotationError::Revoked));
    assert_eq!(ring.revoke_retiring(), None);
}

#[test]
fn a_forced_rekey_leaves_no_window_for_the_compromised_key() {
    let mut ring = KeyRing::new(A, 0);
    ring.force_rekey(B, 0).unwrap();
    assert!(!ring.accepts(&A, 0));
    assert!(ring.accepts(&B, 0));
    assert_eq!(ring.rotate(A, HOUR, 5), Err(RotationError::Revoked));
}

#[test]
fn rotating_to_a_key_already_in_the_ring_is_refused() {
    let mut ring = KeyRing::new(A, 0);
    assert_eq!(ring.rotate(A, HOUR, 0), Err(RotationError::SameKey));
    ring.rotate(B, HOUR, 0).unwrap();
    assert_eq!(ring.rotate(A, HOUR, 1), Err(RotationError::SameKey));
    assert_eq!(ring.rotate(B, HOUR, 1), Err(RotationError::SameKey));
}

#[test]
fn the_schedule_is_off_unless_the_env_names_one() {
    assert_eq!(RotationPolicy::from_env_value(None), None);
    assert_eq!(RotationPolicy::from_env_value(Some("")), None);
    assert_eq!(RotationPolicy::from_env_value(Some("0")), None);
    assert_eq!(RotationPolicy::from_env_value(Some("0,5")), None);
    assert_eq!(RotationPolicy::from_env_value(Some("garbage")), None);
    assert_eq!(
        RotationPolicy::from_env_value(Some("86400000, 3600000")),
        Some(RotationPolicy { rotate_after_ms: 86_400_000, grace_ms: 3_600_000 })
    );
    // Grace is raised to the floor and never outlives the next rotation.
    assert_eq!(
        RotationPolicy::from_env_value(Some("86400000,1")).map(|p| p.grace_ms),
        Some(MIN_GRACE_MS)
    );
    assert_eq!(RotationPolicy::from_env_value(Some("1000,5000")).map(|p| p.grace_ms), Some(1000));
}

/// The reconnect cost across one rotation, in handshake round trips to the welcome, for a
/// fleet of clients that each reconnect once inside the grace. Without a ring, swapping the
/// key drops every live link, and a client's IK to its ticket's (old) key fails and retries
/// XX: one wasted round trip plus XX's two. With the ring, no live link drops at rotation,
/// and a client told the new key re-keys with IK in one round trip.
#[test]
fn a_rotation_inside_the_grace_drops_no_link_and_rekeys_in_one_round_trip() {
    use crate::Pattern;
    let clients = 1000_u64;
    let rotation_at = 0;
    // Each client reconnects at a spread of times inside one hour.
    let reconnect_at = |i: u64| i * HOUR / clients;

    // Before: the responder holds only the new key.
    let swapped = KeyRing::new(B, rotation_at);
    let dropped_before = (0..clients).filter(|_| swapped.must_rekey(&A, rotation_at)).count();
    let rtt_before = 1 + Pattern::Xx.round_trips_to_welcome();

    // After: the ring, with a one-hour grace.
    let mut ring = KeyRing::new(A, 0);
    ring.rotate(B, HOUR, rotation_at).unwrap();
    let dropped_after = (0..clients).filter(|_| ring.must_rekey(&A, rotation_at)).count();
    let rekeyed_in_grace = (0..clients).filter(|&i| ring.accepts(&A, reconnect_at(i))).count();
    let rtt_after = Pattern::Ik.round_trips_to_welcome();

    assert_eq!((dropped_before, rtt_before), (1000, 3));
    assert_eq!((dropped_after, rekeyed_in_grace, rtt_after), (0, 1000, 1));
}
