use super::*;

/// The frames' bytes are the wire: a holder and a daemon of different
/// builds read each other's (little endian, field order frozen).
#[test]
fn suspend_notice_and_resumed_have_frozen_bytes() {
    let notice = SuspendNotice { nonce: 0x0102, reason: SuspendReason::Move, deadline_ms: 250 };
    assert_eq!(notice.encode(), [2, 1, 0, 0, 0, 0, 0, 0, 1, 250, 0, 0, 0]);
    assert_eq!(SuspendNotice::decode(&notice.encode()).unwrap(), notice);
    assert_eq!(encode_quiesced(7), 7u64.to_le_bytes());
    assert_eq!(decode_quiesced(&encode_quiesced(7)).unwrap(), 7);

    let resumed = Resumed { paused_ms: 90, wall_jump_ms: -3, state_digest: b"sha256:ab".to_vec() };
    let bytes = resumed.encode();
    assert_eq!(&bytes[..8], 90u64.to_le_bytes());
    assert_eq!(&bytes[8..16], (-3i64).to_le_bytes());
    assert_eq!(Resumed::decode(&bytes).unwrap(), resumed);
}

/// A newer daemon's reason still asks for a quiesce; a short payload is
/// refused, not read as zeros.
#[test]
fn an_unknown_reason_reads_as_idle_and_a_short_payload_is_refused() {
    let mut bytes =
        SuspendNotice { nonce: 1, reason: SuspendReason::Drain, deadline_ms: 5 }.encode();
    bytes[8] = 9;
    assert_eq!(SuspendNotice::decode(&bytes).unwrap().reason, SuspendReason::Idle);
    assert!(SuspendNotice::decode(&bytes[..12]).is_err());
    assert!(Resumed::decode(&[0; 15]).is_err());
}

/// The kinds are new values, known to this build, and only a version 6
/// link carries them.
#[test]
fn the_kinds_are_new_and_gated_on_version_6() {
    for kind in KINDS {
        assert_eq!(Kind::from_u16(kind as u16), Some(kind));
        assert!(kind as u16 > Kind::Adopted as u16, "a new kind gets a new value");
        assert_eq!(kind.descriptors_with(wire::FLAG_RING), 0);
    }
    assert!(!carries(wire::RING_VERSION) && carries(wire::SUSPEND_VERSION));
    assert!(carries(wire::VERSION), "this build speaks the frames it defines");
}
