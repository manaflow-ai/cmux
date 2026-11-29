use super::*;

#[test]
fn a_packet_goes_again_only_after_the_gap_and_at_most_three_times() {
    let mut sends = Sends::default();
    let t0 = Instant::now();
    let ms = |n| t0 + Duration::from_millis(n);
    assert!(sends.allow(7, ms(0)));
    assert!(sends.allow(8, ms(0)));
    // The generator's 20 ms NACK rounds: every other one goes.
    assert!(!sends.allow(7, ms(20)));
    assert!(sends.allow(7, ms(40)));
    assert!(!sends.allow(7, ms(60)));
    assert!(sends.allow(7, ms(80)));
    assert!(sends.allow(7, ms(120)));
    // Three resends: no more.
    assert!(!sends.allow(7, ms(500)));
    assert!(sends.allow(8, ms(500)));
}

#[test]
fn old_sequence_numbers_are_forgotten_so_a_wrap_sends_again() {
    let mut sends = Sends::default();
    let t0 = Instant::now();
    for seq in 0..=u16::MAX {
        assert!(sends.allow(seq, t0));
    }
    // 65536 later the same number is a new packet.
    assert!(sends.allow(0, t0 + Duration::from_secs(2)));
}
